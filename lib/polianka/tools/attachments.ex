defmodule Polianka.Tools.Attachments do
  @moduledoc """
  Local-path attachments for hub_post / hub_result (TS content.ts prepareAttachments).

  Each attachment (a path string or a map with `path`/`url`) is resolved against the
  session cwd, must be a regular file, must not sit inside the polianka config dir (it
  holds the hub token), and files up to 10 MiB are uploaded to the edge blob store
  (`ctx[:put_blob]` or `Polianka.EdgeLink.Client.put_blob/2`). URL-only entries become links.
  """
  require Logger

  @max_blob 10 * 1024 * 1024

  @kinds %{
    ".png" => {"image", "image/png"},
    ".jpg" => {"image", "image/jpeg"},
    ".jpeg" => {"image", "image/jpeg"},
    ".gif" => {"image", "image/gif"},
    ".webp" => {"image", "image/webp"},
    ".svg" => {"image", "image/svg+xml"},
    ".mp4" => {"video", "video/mp4"},
    ".webm" => {"video", "video/webm"},
    ".mov" => {"video", "video/quicktime"},
    ".csv" => {"table", "text/csv"},
    ".tsv" => {"table", "text/tab-separated-values"},
    ".parquet" => {"table", "application/vnd.apache.parquet"},
    ".diff" => {"diff", "text/x-diff"},
    ".patch" => {"diff", "text/x-diff"},
    ".html" => {"html", "text/html"},
    ".htm" => {"html", "text/html"},
    ".md" => {"markdown", "text/markdown"}
  }

  @spec prepare(map, map) :: {:ok, map} | {:error, String.t()}
  def prepare(ctx, %{"attachments" => list} = args) when is_list(list) and list != [] do
    test_stall()

    Enum.reduce_while(list, {:ok, []}, fn a, {:ok, acc} ->
      case one(ctx, a) do
        {:ok, x} -> {:cont, {:ok, [x | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, out} -> {:ok, Map.put(args, "attachments", Enum.reverse(out))}
      e -> e
    end
  end

  def prepare(_ctx, args), do: {:ok, args}

  # test seam: ms an attachment read stalls for (a slow disk); unset in production
  defp test_stall do
    if ms = Polianka.Config.get(:test_tool_prep_delay_ms) do
      receive do
      after
        ms -> :ok
      end
    end
  end

  defp one(ctx, p) when is_binary(p), do: one(ctx, %{"path" => p})

  defp one(_ctx, %{"url" => u} = a) when is_binary(u) and not is_map_key(a, "path"),
    do: {:ok, a |> Map.put_new("kind", "link") |> Map.put("meta", Map.merge(a["meta"] || %{}, %{"url" => u}))}

  defp one(ctx, %{"path" => p} = a) when is_binary(p) do
    abs = Path.expand(String.trim_leading(p, "@"), ctx[:cwd] || File.cwd!())
    real = realpath(abs)

    cond do
      not File.regular?(real) -> {:error, "attachment_missing:#{p}"}
      in_config_dir?(ctx, real) -> {:error, "attachment_refused:#{p} (the polianka config dir holds the hub token)"}
      true -> file(ctx, a, p, real)
    end
  end

  # already-prepared (blob/local_path) or unknown shapes pass through
  defp one(_ctx, a), do: {:ok, a}

  defp file(ctx, a, p, real) do
    {kind, mime} = kind(real)
    %{size: size} = File.stat!(real)

    base =
      a
      |> Map.delete("path")
      |> Map.merge(%{"local_path" => real, "kind" => a["kind"] || kind, "mime" => a["mime"] || mime, "bytes" => size})
      |> Map.put_new("name", Path.basename(real))

    if size <= @max_blob do
      case upload(ctx, File.read!(real)) do
        {:ok, %{"sha256" => h}} -> {:ok, Map.put(base, "blob", "sha256:" <> h)}
        :skip -> {:ok, base}
        {:error, e} -> {:error, "attachment_upload_failed:#{p}: #{inspect(e)}"}
        other -> {:error, "attachment_upload_failed:#{p}: #{inspect(other)}"}
      end
    else
      {:error, too_large(p, base["kind"], size)}
    end
  end

  defp upload(ctx, bytes) do
    client = ctx[:client] || Polianka.EdgeLink.Client

    cond do
      is_function(ctx[:put_blob], 1) -> ctx.put_blob.(bytes)
      Polianka.Locality.local?(client) -> Polianka.EdgeLink.Client.put_blob(client, bytes)
      Process.whereis(Polianka.TopicNode.Link) != nil -> node_blob(bytes)
      true -> hub_blob(bytes)
    end
  end

  # a topic node: its own blob store keeps the bytes and the link hands them to the hub
  defp node_blob(bytes) do
    case Polianka.TopicNode.Link.put_blob(bytes) do
      {:ok, sha} -> {:ok, %{"sha256" => sha, "size" => byte_size(bytes)}}
      other -> other
    end
  end

  # no edge is reachable from here: the core keeps the bytes in its own blob store, so the report can open them.
  # If that store is down the attachment goes out without bytes, as it did before, and the warning says so.
  defp hub_blob(bytes) do
    store = Polianka.Config.get(:test_blob_store) || Polianka.Topic.store_name()

    case Polianka.Blobs.put(bytes, store: store, origin: "report") do
      {:ok, sha} ->
        {:ok, %{"sha256" => sha, "size" => byte_size(bytes)}}

      other ->
        Logger.warning("attachments: hub blob store refused the bytes, posting without blob: #{inspect(other)}")
        :skip
    end
  end

  defp kind(path) do
    if String.ends_with?(String.downcase(path), ".vl.json"),
      do: {"plot", "application/vnd.vegalite+json"},
      else: Map.get(@kinds, String.downcase(Path.extname(path)), {"file", "application/octet-stream"})
  end

  @doc false
  # A figure upload runs with the hub's (or the edge's) rights, not the session's: only a regular file of a
  # sane size outside the polianka config dir (the hub token) may be read.
  def readable?(full, ctx \\ %{}) do
    real = realpath(Path.expand(full))

    with true <- File.regular?(real),
         true <- in_session_roots?(ctx, real),
         false <- in_config_dir?(ctx, real),
         {:ok, %{size: size}} <- File.stat(real),
         true <- size <= @max_blob do
      true
    else
      _ -> false
    end
  end

  # With a session cwd the file must lie under it, its repo (the main checkout of a tree), the run dir or a
  # folder its access record lets it write in:
  # the hub user can read far more (ssh keys, other topics' data). Without a cwd nothing is narrowed.
  defp in_session_roots?(%{cwd: cwd} = ctx, real) when is_binary(cwd) and cwd != "" do
    roots =
      ([cwd, repo_of(cwd), ctx[:run_dir]] ++ granted_roots(ctx))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.map(&realpath(Path.expand(&1)))

    Enum.any?(roots, &(real == &1 or String.starts_with?(real, &1 <> "/")))
  end

  defp in_session_roots?(_ctx, _real), do: true

  # every folder the session may write in (its effective access record): data paths, sibling repos
  defp granted_roots(%{session: sid} = ctx) when is_binary(sid) do
    case Polianka.Tools.Hub.Lookup.get(ctx, "sessions", sid) do
      %{} = row -> row |> Polianka.Access.of_row() |> Polianka.Access.writable()
      _ -> []
    end
  rescue
    e ->
      Logger.warning("attachments: session access unreadable: #{Exception.message(e)}")
      []
  end

  defp granted_roots(_ctx), do: []

  defp repo_of(cwd) do
    case Regex.run(~r{\A(.*)/dev/worktrees/[^/]+}, cwd) do
      [_, repo] -> repo
      _ -> nil
    end
  end

  defp in_config_dir?(ctx, real) do
    dir =
      ctx[:config_dir] || Polianka.Config.get(:sandbox_config_dir) || Path.join(System.user_home!(), ".config/polianka")

    c = realpath(Path.expand(dir))
    real == c or String.starts_with?(real, c <> "/")
  end

  # resolve symlinks component-wise (no :file.read_link_all on all OTPs)
  defp realpath(path, n \\ 0) do
    Path.split(path)
    |> Enum.reduce({"/", n}, fn
      "/", acc -> acc
      seg, {cur, n} -> {follow(Path.join(cur, seg), n), n}
    end)
    |> elem(0)
  end

  defp follow(p, n) when n < 40 do
    case :file.read_link(p) do
      {:ok, t} -> realpath(Path.expand(to_string(t), Path.dirname(p)), n + 1)
      _ -> p
    end
  end

  defp follow(p, _), do: p

  @doc "The one ffmpeg command that shrinks a clip to fit the hub's 10 MB cap (also in the prompt and the docs)."
  def video_recipe do
    ~s|ffmpeg -i in.mp4 -vf "scale=w='if(gt(iw/ih,16/9),min(1280,iw),-2)'| <>
      ~s|:h='if(gt(iw/ih,16/9),-2,min(720,ih))',fps=30"| <>
      ~s| -c:v libx264 -profile:v high -pix_fmt yuv420p| <>
      ~s| -crf 28 -preset medium -maxrate 2500k -bufsize 5000k -force_key_frames "expr:gte(t,n_forced*2)"| <>
      ~s| -sc_threshold 0 -movflags +faststart -c:a aac -ac 1 -b:a 64k out.mp4|
  end

  @doc false
  def max_blob, do: @max_blob

  # a file over the cap is refused with what to do about it; a video gets the exact shrink command
  defp too_large(name, kind, size) do
    mb = Float.round(size / 1_048_576, 1)
    head = "attachment_too_large:#{name}: #{mb} MB, the hub keeps files up to 10 MB."

    if kind == "video" do
      head <>
        " Shrink it with: #{video_recipe()} (use -an instead of the audio options when the clip has no sound;" <>
        " about 30 s fits in 10 MB, for a longer clip lower -maxrate and -crf or cut it), or send a link."
    else
      head <> ~s( Shrink it, split it, or send a link {"url": ...} instead.)
    end
  end
end
