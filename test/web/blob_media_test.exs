defmodule PoliankaWeb.BlobMediaTest do
  use ExUnit.Case, async: false
  alias Polianka.{Blobs, EventStore}
  alias Polianka.Blobs.Derive
  alias PoliankaWeb.PageCache

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_blobmedia")
    name = :blob_media_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Polianka.Config.put_test(:test_blob_store, name)

    on_exit(fn ->
      Polianka.Config.delete_test(:test_blob_store)
      File.rm_rf(dir)
    end)

    %{store: name}
  end

  defp get(path, headers \\ []) do
    c = Plug.Test.conn(:get, path) |> Plug.Test.init_test_session(%{"user" => "lili"})
    c = Enum.reduce(headers, c, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    PoliankaWeb.Router.call(c, PoliankaWeb.Router.init([]))
  end

  defp h(c, k), do: Plug.Conn.get_resp_header(c, k)

  defp derived_path(store, sha, kind) do
    {:ok, bdir} = Blobs.blobs_dir(store: store)
    Path.join([Derive.derived_dir(bdir), binary_part(sha, 0, 2), sha <> "." <> kind])
  end

  defp put_derived(store, sha, kind, data, suffix \\ "") do
    path = derived_path(store, sha, kind) <> suffix
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, data)
    path
  end

  test "an original has an ETag of its hash, a 304 on revalidation, and never a content-encoding", %{store: s} do
    body = :crypto.strong_rand_bytes(50_000)
    {:ok, sha} = Blobs.put(body, store: s, mime: "video/mp4")

    c = get("/blob/" <> sha)
    assert c.status == 200 and c.resp_body == body
    assert h(c, "etag") == [~s("#{sha}")]
    assert h(c, "cache-control") == ["private, max-age=31536000, immutable"]
    assert h(c, "accept-ranges") == ["bytes"]
    assert h(c, "content-encoding") == []

    c = get("/blob/" <> sha, [{"range", "bytes=0-9"}, {"accept-encoding", "gzip, br"}])
    assert c.status == 206 and h(c, "content-encoding") == []

    c = get("/blob/" <> sha, [{"if-none-match", ~s("#{sha}")}])
    assert c.status == 304 and c.resp_body == ""
    assert h(c, "etag") == [~s("#{sha}")] and h(c, "cache-control") == ["private, max-age=31536000, immutable"]

    assert get("/blob/" <> sha, [{"if-none-match", ~s(W/"#{sha}", "other")}]).status == 304
    assert get("/blob/" <> sha, [{"if-none-match", ~s("other")}]).status == 200
  end

  test "the mime of a blob is looked up once and kept", %{store: s} do
    {:ok, sha} = Blobs.put(:crypto.strong_rand_bytes(2_000), store: s, mime: "video/mp4")
    assert PageCache.keep_get({:mime, sha}) == []

    assert get("/blob/" <> sha).status == 200
    assert [{_, _, "video/mp4", _}] = PageCache.keep_get({:mime, sha})
  end

  test "a blob without a mime is sniffed once: an mp4 header gives video/mp4", %{store: s} do
    body = <<0, 0, 0, 32, "ftypisom", 0, 0, 2, 0, "isomiso2avc1mp41">> <> :crypto.strong_rand_bytes(1_000)
    {:ok, sha} = Blobs.put(body, store: s)

    c = get("/blob/" <> sha)
    assert ["video/mp4" <> _] = h(c, "content-type")
    assert [{_, _, "video/mp4", _}] = PageCache.keep_get({:mime, sha})
  end

  test "a cached stream is served ranged with its own ETag, and 304 on revalidation", %{store: s} do
    {:ok, sha} = Blobs.put(:crypto.strong_rand_bytes(3_000), store: s, mime: "video/mp4")
    put_derived(s, sha, "stream", "0123456789abcdef")

    c = get("/blob/#{sha}/d/stream")
    assert c.status == 200 and c.resp_body == "0123456789abcdef"
    assert ["video/mp4" <> _] = h(c, "content-type")
    assert h(c, "etag") == [~s("#{sha}-stream")] and h(c, "accept-ranges") == ["bytes"]
    assert h(c, "content-encoding") == []

    c = get("/blob/#{sha}/d/stream", [{"range", "bytes=4-7"}])
    assert c.status == 206 and c.resp_body == "4567"
    assert h(c, "content-range") == ["bytes 4-7/16"]

    assert get("/blob/#{sha}/d/stream", [{"range", "bytes=100-"}]).status == 416
    assert get("/blob/#{sha}/d/stream", [{"if-none-match", ~s("#{sha}-stream")}]).status == 304
  end

  test "a clip that is already light has no stream: the original is served instead", %{store: s} do
    {:ok, sha} = Blobs.put(:crypto.strong_rand_bytes(3_000), store: s, mime: "video/mp4")
    put_derived(s, sha, "stream", "light", ".light")

    c = get("/blob/#{sha}/d/stream")
    assert c.status == 302 and h(c, "location") == ["/blob/" <> sha]
  end

  test "image derivatives are ranged too, and a poster of a missing video is a 404", %{store: s} do
    {:ok, img} = Blobs.put(:crypto.strong_rand_bytes(3_000), store: s, mime: "image/png")
    put_derived(s, img, "thumb480", "webp-bytes")
    c = get("/blob/#{img}/d/thumb480", [{"range", "bytes=0-3"}])
    assert c.status == 206 and c.resp_body == "webp"
    assert h(c, "etag") == [~s("#{img}-thumb480")]

    {:ok, vid} = Blobs.put(:crypto.strong_rand_bytes(3_000), store: s, mime: "video/mp4")
    put_derived(s, vid, "poster", "x", ".fail")
    assert get("/blob/#{vid}/d/poster").status == 404
  end
end
