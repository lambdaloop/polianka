defmodule PoliankaWeb.BlobStreamTest do
  use ExUnit.Case, async: false
  alias Polianka.{Blobs, EventStore}
  alias Polianka.Blobs.{Derive, Gc}
  require Phoenix.LiveViewTest

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_blobstream")
    name = :blob_stream_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Polianka.Config.put_test(:test_blob_store, name)

    on_exit(fn ->
      Polianka.Config.delete_test(:test_blob_store)
      File.rm_rf(dir)
    end)

    %{store: name, dir: dir}
  end

  defp get(path, headers \\ []) do
    c = Plug.Test.conn(:get, path) |> Plug.Test.init_test_session(%{"user" => "lili"})
    c = Enum.reduce(headers, c, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    PoliankaWeb.Router.call(c, PoliankaWeb.Router.init([]))
  end

  test "blobs stream from a plain cache and honour Range", %{store: s} do
    body = :crypto.strong_rand_bytes(100_000)
    {:ok, sha} = Blobs.put(body, store: s, mime: "application/octet-stream")

    c = get("/blob/" <> sha)
    assert c.status == 200 and c.resp_body == body
    assert Plug.Conn.get_resp_header(c, "accept-ranges") == ["bytes"]

    c = get("/blob/" <> sha, [{"range", "bytes=10-19"}])
    assert c.status == 206 and c.resp_body == binary_part(body, 10, 10)
    assert Plug.Conn.get_resp_header(c, "content-range") == ["bytes 10-19/100000"]

    c = get("/blob/" <> sha, [{"range", "bytes=-5"}])
    assert c.status == 206 and c.resp_body == binary_part(body, 99_995, 5)

    c = get("/blob/" <> sha, [{"range", "bytes=99990-"}])
    assert c.status == 206 and byte_size(c.resp_body) == 10

    c = get("/blob/" <> sha, [{"range", "bytes=200000-"}])
    assert c.status == 416
    assert Plug.Conn.get_resp_header(c, "content-range") == ["bytes */100000"]
  end

  @tag :ffmpeg
  test "image derivatives are generated once with ffmpeg and cached", %{store: s, dir: dir} do
    if System.find_executable("ffmpeg") == nil, do: flunk("ffmpeg not on PATH")
    png = Path.join(dir, "in.png")
    {_, 0} = System.cmd("ffmpeg", ~w(-v error -f lavfi -i color=c=red:s=1200x800 -frames:v 1 -y #{png}))
    {:ok, sha} = Blobs.put(File.read!(png), store: s, mime: "image/png")

    c = get("/blob/#{sha}/d/thumb480")
    assert c.status == 200
    assert ["image/webp" <> _] = Plug.Conn.get_resp_header(c, "content-type")
    assert <<"RIFF", n::little-32, "WEBP", _::binary>> = c.resp_body
    # a browser rejects a RIFF size that does not match (ffmpeg on a pipe leaves it 0)
    assert n == byte_size(c.resp_body) - 8

    {:ok, bdir} = Blobs.blobs_dir(store: s)
    cached = Path.join([Derive.derived_dir(bdir), binary_part(sha, 0, 2), sha <> ".thumb480"])
    assert File.regular?(cached)
    # an old cached derivative with ffmpeg's pipe header (size 0, size bytes appended) is healed
    good = File.read!(cached)
    <<"RIFF", _::32, rest::binary>> = good
    File.write!(cached, <<"RIFF", 0::32, rest::binary, byte_size(good) - 8::little-32>>)
    assert get("/blob/#{sha}/d/thumb480").resp_body == good
    assert File.read!(cached) == good
    File.write!(cached, "cached-marker")
    assert get("/blob/#{sha}/d/thumb480").resp_body == "cached-marker"
    assert get("/blob/#{sha}/d/bogus").status == 404
  end

  test "riff_fix: pipe-written WebP gets its RIFF size, trailing bytes dropped; other data untouched" do
    vp8 = <<"VP8 ", 5::little-32, "abcde", 0>>

    assert Derive.riff_fix(<<"RIFF", 0::32, "WEBP", vp8::binary, 18::little-32>>) ==
             <<"RIFF", 18::little-32, "WEBP", vp8::binary>>

    assert Derive.riff_fix("not webp") == "not webp"
  end

  test "GC is dry-run first, keeps referenced/pinned/young, trashes and restores", %{store: s, dir: dir} do
    {:ok, keep} = Blobs.put("referenced", store: s)
    {:ok, pinned} = Blobs.put("pinned", store: s)
    {:ok, orphan} = Blobs.put("orphan", store: s)

    {:ok, _} =
      EventStore.append(s, "t", [%{"id" => "e1", "type" => "post.created", "payload" => %{"blob" => "sha256:" <> keep}}])

    opts = [store: s, data_dir: dir, min_age_days: 0]
    Gc.pin([pinned], opts)

    r = Gc.run(opts)
    assert r.dry_run and Enum.map(r.candidates, & &1.sha) == [orphan]
    assert r.kept[:pinned] == 1 and r.kept[:referenced] == 1
    {:ok, bdir} = Blobs.blobs_dir(store: s)
    assert File.regular?(Blobs.path(bdir, orphan))

    # young files are not candidates
    assert Gc.run(Keyword.put(opts, :min_age_days, 30)).candidates == []

    r = Gc.run(Keyword.put(opts, :apply, true))
    refute r.dry_run
    refute File.exists?(Blobs.path(bdir, orphan))
    assert [%{sha: ^orphan}] = Gc.trash_list(opts)
    assert Gc.purge(opts).purged == []
    assert Gc.restore([orphan], opts) == [orphan]
    assert File.regular?(Blobs.path(bdir, orphan))
    assert Gc.trash_list(opts) == []
  end

  test "vega-lite attachments render as chart islands" do
    html =
      Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1,
        a: %{
          "blob" => "sha256:" <> String.duplicate("a", 64),
          "mime" => "application/vnd.vegalite.v5+json",
          "kind" => "plot"
        }
      )

    assert html =~ ~s(data-vega="/blob/#{String.duplicate("a", 64)}")
    assert File.regular?(Application.app_dir(:polianka, "priv/static/vega.js"))
  end

  test "the service worker keeps a bounded page cache and bypasses blobs" do
    sw = File.read!(Application.app_dir(:polianka, "priv/static/sw.js"))
    assert sw =~ "x-plk-at" and sw =~ "/blob" and sw =~ "/offline"
    assert PoliankaWeb.BlobController.range(["bytes=5-1"], 10) == :full
    assert PoliankaWeb.BlobController.range(["bytes=10-"], 10) == :unsatisfiable
  end
end
