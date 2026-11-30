defmodule Polianka.Tools.Files.Studio do
  @moduledoc """
  `hub_studio`: versioned studio sets in the topic folder.
  """

  require Logger

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Attachments
  alias Polianka.Tools.Files.Store

  @text_ext ~r/\.(md|markdown|tex|bib|rst|txt|qmd|org)$/i

  # ============================================================== hub_studio

  defp studio_file(ctx, set), do: Path.join([Store.topic_dir(ctx), "studio", "#{set}.json"])

  defp studio_emit(ctx, op, s, v, extra \\ %{}, takeaway \\ nil) do
    Store.emit(
      ctx,
      "studio.version",
      s["session"],
      Map.merge(
        %{
          "op" => op,
          "set" => s["set"],
          "v" => v && v["v"],
          "session" => s["session"],
          "post" => v && v["post"],
          "path" => v && v["path"],
          "files" => (v && v["files"]) || []
        },
        extra
      ),
      takeaway || "#{s["set"]} v#{(v && v["v"]) || "?"} #{op}"
    )
  end

  @doc false
  def studio(ctx, args) do
    if to_string(args["op"] || "version") == "discard" do
      set = studio_set!(args["set"])
      Store.locked(studio_file(ctx, set), fn -> studio_discard(ctx, set, args) end)
    else
      r = Store.locked(studio_file(ctx, studio_set!(args["set"])), fn -> studio_version(ctx, args) end)

      {:ok,
       %{
         "text" =>
           "Posted #{args["set"]} v#{r.v}#{if r.notes != [], do: " (#{Enum.join(r.notes, "; ")})", else: ""}. Lili picks a version on the web; keep iterating only if asked.",
         "details" => %{"v" => r.v, "post" => r.post_draft}
       }}
    end
  end

  defp studio_set!(set) do
    unless is_binary(set) and String.length(set) <= 48 and Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, set) and
             not String.contains?(set, ".."),
           do: Store.fail("bad_name", "set: a slug (a-z, 0-9, . _ -)")

    set
  end

  defp studio_discard(ctx, set, args) do
    s = Store.read_json(studio_file(ctx, set), nil) || Store.fail("not_found", "no studio set #{set}")
    v = args["v"]
    ver = Enum.find(s["versions"], &(&1["v"] == v)) || Store.fail("not_found", "no v#{v} in #{set}")
    ver = Map.put(ver, "discarded", true)
    s = %{s | "versions" => Enum.map(s["versions"], &if(&1["v"] == v, do: ver, else: &1))}
    Store.write_json(studio_file(ctx, set), s)
    studio_emit(ctx, "discarded", s, ver)
    {:ok, %{"text" => "Discarded #{set} v#{v}.", "details" => ver}}
  end

  defp studio_version(ctx, a) do
    set = studio_set!(a["set"])
    sid = ctx.session_id
    s = open_set(ctx, set, sid)
    v = ((List.last(s["versions"]) || %{})["v"] || 0) + 1
    srcs = Enum.filter([a["path"] | a["files"] || []], &(is_binary(&1) and &1 != ""))
    if srcs == [], do: Store.fail("invalid", "give path (the artifact or text file) or files")
    dest_dir = Path.join([Store.dev_dir(ctx), "sessions", Store.session_dir_name(ctx, sid), "studio", set])
    real = Map.new(srcs, &{&1, Store.contained!(ctx, &1, "path")})
    for f <- srcs, not File.regular?(real[f]), do: Store.fail("not_found", "no file at #{f}")
    File.mkdir_p!(dest_dir)
    {out, src} = copy_sources(ctx, srcs, real, dest_dir, v)
    {params_rel, notes} = copy_params(ctx, srcs, real, dest_dir, v)

    ver = %{
      "v" => v,
      "post" => nil,
      "path" => hd(out),
      "files" => out,
      "src" => src,
      "note" => a["note"],
      "at" => Store.now(ctx),
      "params" => params_rel
    }

    post_version(ctx, %{set: set, s: s, ver: ver, out: out, src: src, notes: notes})
  end

  defp open_set(ctx, set, sid) do
    s = Store.read_json(studio_file(ctx, set), nil)

    if s && s["session"] != sid,
      do:
        Store.fail("set_taken", "studio set #{set} belongs to another session (#{s["session"]}); pick another set name")

    if s && s["state"] == "closed", do: Store.fail("closed", "studio set #{set} is closed")

    s ||
      %{
        "schema" => "polianka.studio_set/2",
        "set" => set,
        "session" => sid,
        "mode" => ctx[:mode] || "studio",
        "versions" => [],
        "picked" => nil,
        "state" => "open"
      }
  end

  defp copy_sources(ctx, srcs, real, dest_dir, v) do
    srcs
    |> Enum.with_index()
    |> Enum.map(fn {f, i} ->
      ab = real[f]
      ext = Path.extname(ab)
      dest = Path.join(dest_dir, if(i == 0, do: "v#{v}#{ext}", else: "v#{v}-#{i + 1}#{ext}"))
      same = Polianka.GitLock.realpath(dest) == ab

      if File.exists?(dest) and not same,
        do:
          Store.fail("immutable", "studio versions are immutable; #{Store.rel(ctx, dest)} exists — post a new version")

      unless same, do: Raw.copy!(:workfile, ab, dest)
      r = Store.rel(ctx, Store.abs(ctx, f))

      {Store.rel(ctx, dest),
       if(String.starts_with?(r, "/") or r == "dev" or String.starts_with?(r, "dev/"), do: nil, else: r)}
    end)
    |> Enum.unzip()
  end

  defp copy_params(ctx, srcs, real, dest_dir, v) do
    src0 = real[hd(srcs)]

    params =
      Enum.find_value([String.replace(src0, ~r/\.[^.\/]+$/, "") <> ".params.json", src0 <> ".params.json"], fn c ->
        File.exists?(c) && Store.contained!(ctx, c, "params file")
      end)

    cond do
      params ->
        d = Path.join(dest_dir, "v#{v}.params.json")
        if Path.expand(params) != Path.expand(d), do: Raw.copy!(:workfile, params, d)
        {Store.rel(ctx, d), []}

      Enum.all?(srcs, &Regex.match?(@text_ext, &1)) ->
        {nil, []}

      true ->
        {nil, ["params missing (no <name>.params.json next to the artifact)"]}
    end
  end

  defp post_version(ctx, %{set: set, s: s, ver: ver, out: out, src: src, notes: notes}) do
    v = ver["v"]
    note = ver["note"]
    from = Enum.reject(src, &is_nil/1)

    draft = %{
      "node" => ctx.session_id,
      "takeaway" => String.slice("#{set} v#{v}#{if note, do: ": #{note}", else: ""}", 0, 120),
      "text" =>
        "Version #{v} of #{set}#{if from != [], do: " (#{Enum.join(from, ", ")})", else: ""}.#{if note, do: "\n\n#{note}", else: ""}",
      "attachments" => Enum.map(out, &%{"path" => &1}),
      "studio" => %{"set" => set, "v" => v, "path" => hd(out)}
    }

    # the runtime's post (core §5 Post.studio): a post.created event with a minted id
    post_id = "p" <> Store.new_id(ctx)

    Store.emit(
      ctx,
      "post.created",
      ctx.session_id,
      Map.merge(draft, %{
        "id" => post_id,
        "level" => "fyi",
        "attachments" => studio_attachments(ctx, out)
      }),
      draft["takeaway"]
    )

    ver = %{ver | "post" => post_id}
    s = %{s | "versions" => s["versions"] ++ [ver]}
    Store.write_json(studio_file(ctx, set), s)
    studio_emit(ctx, "posted", s, ver, %{"note" => note, "src" => from}, "#{set} v#{v} posted")
    %{v: v, version: ver, post_draft: draft, notes: notes}
  end

  # the posted files carry blob, bytes and mime like any other attachment, so the report can open them;
  # when preparing fails, the post still goes out with the bare path shape
  defp studio_attachments(ctx, out) do
    bare = Enum.map(out, &%{"local_path" => &1, "kind" => "file", "name" => Path.basename(&1)})

    case Attachments.prepare(ctx, %{"attachments" => Enum.map(out, &%{"path" => Store.abs(ctx, &1)})}) do
      {:ok, %{"attachments" => prepared}} when length(prepared) == length(out) ->
        Enum.zip_with(bare, prepared, &Map.merge(&1, Map.take(&2, ["blob", "bytes", "mime"])))

      other ->
        Logger.warning("studio post for #{ctx.session_id} goes out without blobs: #{inspect(other)}")
        bare
    end
  end
end
