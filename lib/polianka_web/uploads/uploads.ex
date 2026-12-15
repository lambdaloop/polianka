defmodule PoliankaWeb.Uploads do
  @moduledoc """
  Composer attachments (port of the TS hub's routes.py `/api/uploads` + api_send, 01 §4.11.4).

  Resumable upload: `offer/4` (POST /api/uploads) names a blob by sha256 and size, `write_chunk/3`
  (PATCH /api/uploads/:sha with `Upload-Offset`) appends bytes. The partial file lives under
  `<data>/uploads/<sha>`; once all bytes are there the sha256 is verified and the blob is stored
  through `Polianka.Blobs` (origin "web"). A file is attached only once complete.

  `send/4` builds the rpc exactly as TS api_send does: `rpc.images` = `[{type: "image", data: <b64>,
  mimeType}]`, `args.files` = `[{sha256, name, bytes, mime}]`.
  """
  alias Polianka.{Blobs, EventStore, Topic}
  alias Polianka.Persist.Raw
  alias PoliankaWeb.Read

  @hex ~r/\A[0-9a-f]{64}\z/
  @max_chunk 4 * 1024 * 1024
  @image_mimes ~w(image/png image/jpeg image/gif image/webp)

  def max_chunk, do: @max_chunk
  def max_bytes, do: Polianka.Config.get(:max_upload_bytes)
  def store, do: Polianka.Config.get(:test_blob_store)
  def hex?(s), do: is_binary(s) and Regex.match?(@hex, s)

  @doc "Partial-upload directory (beside the blobs dir unless `:upload_dir` is configured)."
  def dir do
    case Polianka.Config.get(:upload_dir) do
      nil ->
        case EventStore.info(store()) do
          %{blobs_dir: d} -> Path.join(Path.dirname(d), "uploads")
          _ -> Path.join(System.tmp_dir!(), "polianka_uploads")
        end

      d ->
        d
    end
  end

  @doc "Start (or resume) an upload. `{:ok, offset}`; offset == bytes when the hub already has the blob."
  def offer(sha, n, mime, name) do
    cond do
      not hex?(sha) or not is_integer(n) or n <= 0 ->
        {:error, :invalid_args}

      n > max_bytes() ->
        {:error, :too_large}

      disk_low?(n) ->
        {:error, :disk_low}

      true ->
        # under the same lock as write_chunk: a re-offer from another tab must not truncate a part being appended
        :global.trans({{__MODULE__, sha}, self()}, fn -> start_offer(sha, n, mime, name) end)
    end
  end

  defp start_offer(sha, n, mime, name) do
    d = dir()
    File.mkdir_p!(d)

    if is_binary(name) and name != "",
      do: Raw.write!(:blob, name_path(d, sha), String.slice(name, 0, 200))

    if complete?(sha) do
      {:ok, n}
    else
      old = with {:ok, mj} <- File.read(meta_path(d, sha)), %{} = m <- JSON.decode!(mj), do: m, else: (_ -> %{})
      meta = %{"bytes" => n, "mime" => mime || old["mime"] || "application/octet-stream"}
      Raw.write!(:blob, meta_path(d, sha), JSON.encode!(meta))
      p = part_path(d, sha)

      size =
        case File.stat(p) do
          {:ok, %{size: s}} when s <= n ->
            s

          _ ->
            Raw.write!(:blob, p, "")
            0
        end

      {:ok, size}
    end
  end

  # TS hub health.py:16-49: blobs are refused when the disk would drop below 2 GiB free.
  # `:test_upload_free` (a fun `dir -> {:ok, %{avail: bytes}}`) replaces df in tests; a failed check never refuses.
  @min_free 2 * 1024 * 1024 * 1024
  def min_free, do: @min_free

  defp disk_low?(n) do
    free = Polianka.Config.get(:test_upload_free)
    d = existing(dir())

    case free.(d) do
      {:ok, %{avail: avail}} -> avail - n < @min_free
      _ -> false
    end
  catch
    _, _ -> false
  end

  defp existing(d) do
    p = Path.dirname(d)
    if File.dir?(d) or p == d, do: d, else: existing(p)
  end

  @doc "Append a chunk at `off`. `{:want, offset}` | `{:have, offset}` | `{:error, reason}` (`{:conflict, offset}` on a wrong offset)."
  def write_chunk(sha, off, data) do
    cond do
      not hex?(sha) -> {:error, :not_found}
      byte_size(data) > @max_chunk -> {:error, :too_large}
      true -> :global.trans({{__MODULE__, sha}, self()}, fn -> do_chunk(sha, off, data) end)
    end
  end

  defp do_chunk(sha, off, data) do
    d = dir()

    with {:ok, mj} <- File.read(meta_path(d, sha)), %{"bytes" => n, "mime" => mime} <- JSON.decode!(mj) do
      p = part_path(d, sha)

      cur =
        case File.stat(p) do
          {:ok, %{size: s}} -> s
          _ -> 0
        end

      cond do
        off != cur ->
          {:conflict, cur}

        cur + byte_size(data) > n ->
          {:error, :too_large}

        true ->
          Raw.append!(:blob, p, data)
          new = cur + byte_size(data)
          if new < n, do: {:want, new}, else: finish(d, sha, p, mime, n)
      end
    else
      _ -> if complete?(sha), do: {:have, 0}, else: {:error, :not_found}
    end
  end

  defp finish(d, sha, p, mime, n) do
    # streamed in 1 MiB chunks: the part file (up to the upload cap, 200 MB by default) is never held in memory
    result =
      with {:ok, w} <- Blobs.open_stream(sha, store: store()) do
        case copy_part(p, w) do
          {:ok, w} -> Blobs.close_stream(w, mime, store: store(), origin: "web")
          e -> e
        end
      end

    File.rm(p)
    File.rm(meta_path(d, sha))

    case result do
      {:ok, _} -> {:have, n}
      {:error, :sha_mismatch} -> {:error, :hash_mismatch}
      e -> {:error, e}
    end
  end

  @doc false
  def copy_part(path, w) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce_while({:ok, w}, fn chunk, {:ok, w} ->
      case Blobs.write_stream(w, chunk) do
        {:ok, w} -> {:cont, {:ok, w}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, w} ->
        {:ok, w}

      e ->
        Blobs.abort_stream(w)
        e
    end
  rescue
    # reading the part file failed midway: the temp blob must not be left behind
    e in File.Error ->
      Blobs.abort_stream(w)
      {:error, e}
  end

  @doc "Index row `%{\"bytes\", \"mime\"}` of a stored blob, or nil."
  def row(sha) do
    if hex?(sha) do
      case EventStore.Reader.q(store(), "SELECT bytes, mime FROM blobs WHERE sha256 = ?1", [sha], 5_000) do
        {:ok, [[b, m]]} -> if Blobs.exists?(sha, store: store()), do: %{"bytes" => b, "mime" => m}
        _ -> nil
      end
    end
  catch
    :exit, _ -> nil
  end

  def complete?(sha), do: row(sha) != nil

  def name(sha) do
    case File.read(name_path(dir(), sha)) do
      {:ok, n} when n != "" -> n
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc "`{rpc_images, files}` from the composer's params (`images[]`, `files[]`, `names[sha]`); incomplete blobs are skipped."
  def parts(p) do
    names = if is_map(p["names"]), do: p["names"], else: %{}
    imgs = list(p["images"]) |> Enum.map(&image_content/1) |> Enum.reject(&is_nil/1)

    files =
      for sha <- list(p["files"]), r = row(sha), r != nil do
        %{
          "sha256" => sha,
          "name" => present(names[sha]) || name(sha) || String.slice(sha, 0, 12),
          "bytes" => r["bytes"],
          "mime" => r["mime"]
        }
      end

    {imgs, files}
  end

  @doc """
  What a message carries for its bubble: `[%{"sha256", "name", "bytes", "mime"}]` for every complete image
  and file, in the order sent. It rides with the message to its durable user row, so her bubble shows
  thumbnails and file chips after the send and after a reload.
  """
  def attachments(p) do
    names = if is_map(p["names"]), do: p["names"], else: %{}

    for sha <- Enum.uniq(list(p["images"]) ++ list(p["files"])), r = row(sha), r != nil do
      %{
        "sha256" => sha,
        "name" => present(names[sha]) || name(sha) || String.slice(sha, 0, 12),
        "bytes" => r["bytes"],
        "mime" => r["mime"]
      }
    end
  end

  @doc """
  The system reminder that tells the session where the non-image files are (jcode gets images inline, other
  files only through this line): one line per file with its name, size and a plain copy on disk. nil when none.
  """
  def files_reminder(atts) do
    lines =
      for a <- atts, not image?(a), path = plain_path(a["sha256"]) do
        "- #{a["name"]} (#{human(a["bytes"])}, #{a["mime"]}): #{path}"
      end

    if lines != [], do: Enum.join(["Lili attached these files to her message (read them from disk):" | lines], "\n")
  end

  defp image?(a), do: String.starts_with?(to_string(a["mime"]), "image/")

  defp plain_path(sha) do
    case Blobs.plain(sha, store: store()) do
      {:ok, path, _} -> path
      _ -> nil
    end
  end

  @doc "Bytes for people: 812 B, 14 KB, 3.2 MB."
  def human(n) when is_integer(n) and n < 1024, do: "#{n} B"
  def human(n) when is_integer(n) and n < 1_048_576, do: "#{round(n / 1024)} KB"
  def human(n) when is_integer(n), do: "#{Float.round(n / 1_048_576, 1)} MB"
  def human(_), do: "?"

  @doc "True when the params name any attachment (complete or not)."
  def any?(p), do: list(p["images"]) != [] or list(p["files"]) != []

  # TS (routes.py) re-encodes to a ≤2048 px JPEG (quality 90) and keeps that copy as a derived blob, so the
  # model gets a bounded image and the thumbnail resolves. Done with ImageMagick when it is installed; when it
  # is missing or fails, a browser-renderable original goes as-is (its mime kept), anything else is dropped.
  defp image_content(sha) do
    with %{"mime" => m} <- row(sha), {:ok, bytes} <- Blobs.get(sha, store: store()) do
      case String.starts_with?(to_string(m), "image/") && jpeg(bytes) do
        {:ok, j} ->
          Blobs.put(j, store: store(), mime: "image/jpeg", origin: "derived")
          %{"type" => "image", "data" => Base.encode64(j), "mimeType" => "image/jpeg"}

        _ when m in @image_mimes ->
          %{"type" => "image", "data" => Base.encode64(bytes), "mimeType" => m}

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  @doc "`{:ok, jpeg}`: `bytes` re-encoded as a JPEG no larger than 2048 px on its longer side (first frame)."
  def jpeg(bytes) when is_binary(bytes) do
    with exe when is_binary(exe) <- Polianka.Config.get(:convert_exe) || System.find_executable("convert") do
      tmp = Path.join(System.tmp_dir!(), "plk-img-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false))
      Raw.write!(:blob, tmp, bytes)

      try do
        convert(exe, tmp)
      after
        File.rm(tmp)
      end
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # bounded memory, area and time: the bytes are user-uploaded and decoded on the send path
  @convert_limits ~w(-limit memory 256MiB -limit map 512MiB -limit area 128MP -limit time 20)
  @convert_ops ~w(-auto-orient -resize 2048x2048> -background white -flatten -quality 90 jpeg:-)

  defp convert(exe, tmp) do
    args = @convert_limits ++ [tmp <> "[0]"] ++ @convert_ops

    case Polianka.PortCmd.cmd(exe, args, stderr_to_stdout: false, timeout: 30_000) do
      {<<0xFF, 0xD8, _::binary>> = j, 0} -> {:ok, j}
      _ -> :error
    end
  end

  @doc """
  Send text with attachments (TS api_send). Same rpc as `PoliankaWeb.Actions.send/3` plus `rpc.images`
  and `args.files`. `{:error, :empty_message}` when nothing is left once incomplete uploads are dropped.
  """
  def send(nid, text, p, opts \\ []) do
    {imgs, files} = parts(p)

    with {:ok, s} <- Read.node(nid, opts) do
      args = %{"rpc" => send_rpc(text, p, imgs, Keyword.get(opts, :mode, :send))}
      args = if list(p["files"]) != [], do: Map.put(args, "files", files), else: args

      cond do
        String.trim(text) == "" and imgs == [] and files == [] ->
          {:error, :empty_message}

        # a ✔ session reopens with the text (attachments need it running: send them after)
        s["status"] == "complete" and String.trim(text) != "" ->
          PoliankaWeb.Actions.reopen(nid, Keyword.put(opts, :text, text))

        s["status"] == "complete" ->
          {:error, :target_complete}

        true ->
          cmd(s["topic"], nid, args, opts)
      end
    end
  end

  defp send_rpc(text, p, imgs, mode) do
    type = %{send: "prompt", steer: "steer", follow_up: "follow_up"} |> Map.fetch!(mode)
    atts = attachments(p)
    rpc = %{"type" => type, "message" => text}
    rpc = if type == "prompt", do: Map.put(rpc, "streamingBehavior", "steer"), else: rpc
    rpc = if list(p["images"]) != [], do: Map.put(rpc, "images", imgs), else: rpc
    rpc = if atts != [], do: Map.put(rpc, "attachments", atts), else: rpc

    case files_reminder(atts) do
      r when is_binary(r) -> Map.put(rpc, "reminder", r)
      _ -> rpc
    end
  end

  defp cmd(tid, nid, args, opts) do
    t = Read.timeout(opts)

    with {:ok, _} <- Read.ensure_topic(tid, t) do
      c = %{
        "op" => "rpc",
        "args" => args,
        "node" => nid,
        "actor" => "human",
        "via" => "web",
        "idem_key" => opts[:idem_key]
      }

      case Topic.command(tid, c, t) do
        {:ok, %{"id" => id}} -> {:ok, id}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end

  defp list(nil), do: []
  defp list(s) when is_binary(s), do: if(hex?(s), do: [s], else: [])
  defp list(l) when is_list(l), do: l |> Enum.filter(&hex?/1) |> Enum.uniq()
  defp list(%{} = m), do: m |> Map.values() |> list()
  defp list(_), do: []

  defp present(s) when is_binary(s) and s != "", do: s
  defp present(_), do: nil

  defp part_path(d, sha), do: Path.join(d, sha <> ".part")
  defp meta_path(d, sha), do: Path.join(d, sha <> ".json")
  defp name_path(d, sha), do: Path.join(d, sha <> ".name")

  @doc "What the composer shows for an upload over the cap: the limit and what to do."
  def too_large_text,
    do: "over 10 MB: shrink it (a video: see the ffmpeg recipe in docs/architecture.md), split it, or send a link"
end
