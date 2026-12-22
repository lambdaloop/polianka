defmodule PoliankaWeb.BlobControllerTest do
  use ExUnit.Case, async: false
  alias Polianka.{Blobs, EventStore}

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_blob")
    name = :blob_test_store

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

  defp get(path, session \\ %{"user" => "lili"}) do
    Plug.Test.conn(:get, path)
    |> Plug.Test.init_test_session(session)
    |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
  end

  test "serves blob bytes with their mime, needs a login, derivatives fall back to the image", %{store: s} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "fake">>
    {:ok, sha} = Blobs.put(png, store: s, mime: "image/png")
    {:ok, csv} = Blobs.put("a,b\n1,2\n", store: s, mime: "text/csv")

    c = get("/blob/" <> sha)
    assert c.status == 200 and c.resp_body == png
    assert ["image/png" <> _] = Plug.Conn.get_resp_header(c, "content-type")

    c = get("/blob/#{sha}/d/thumb480")
    assert c.status == 302 and Plug.Conn.get_resp_header(c, "location") == ["/blob/" <> sha]

    c = get("/blob/" <> csv)
    assert c.status == 200
    assert [_] = Plug.Conn.get_resp_header(c, "content-disposition")
    assert get("/blob/#{csv}/d/thumb480").status == 404

    assert get("/blob/" <> String.duplicate("0", 64)).status == 404
    assert get("/blob/..%2Fetc").status == 404
    assert get("/blob/" <> sha, %{}).status == 302
  end

  test "a blob stored without a mime is sniffed: image served inline, thumbnails redirect", %{store: s} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "no-mime">>
    {:ok, sha} = Blobs.put(png, store: s)
    c = get("/blob/" <> sha)
    assert c.status == 200
    assert ["image/png" <> _] = Plug.Conn.get_resp_header(c, "content-type")
    assert Plug.Conn.get_resp_header(c, "content-disposition") == []
    c = get("/blob/#{sha}/d/thumb480")
    assert c.status == 302 and Plug.Conn.get_resp_header(c, "location") == ["/blob/" <> sha]
    assert PoliankaWeb.BlobController.sniff(<<0xFF, 0xD8, 0xFF, 0>>) == "image/jpeg"
    assert PoliankaWeb.BlobController.sniff("<svg onload=x>") == "application/octet-stream"
  end

  describe "lazy edge blobs" do
    setup %{store: s} do
      core = :"blob_edge_core_#{System.unique_integer([:positive])}"
      start_supervised!({Polianka.EdgeLink.Core, name: core, store: s})
      Polianka.Config.put_test(:test_edge_core, core)
      on_exit(fn -> Polianka.Config.delete_test(:test_edge_core) end)
      %{core: core}
    end

    defp report(core, edge, seq, bytes) do
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

      ev = %{
        "id" => "ev_#{edge}_#{seq}",
        "type" => "report.figure",
        "ts" => "2024-11-20T00:00:00Z",
        "payload" => %{"figures" => [%{"sha256" => sha, "size" => byte_size(bytes)}]}
      }

      {:ok, ^seq, []} =
        Polianka.EdgeLink.Core.events(
          edge,
          [%{"seq" => seq, "sid" => "s_#{edge}", "topic" => "tp_b", "ev" => ev}],
          core
        )

      sha
    end

    # a fake edge link that answers blob_get from `blobs`
    defp edge(core, name, blobs) do
      pid = spawn(fn -> serve(core, name, blobs) end)
      {:ok, _} = Polianka.EdgeLink.Core.register(name, pid, core)
      pid
    end

    defp serve(core, name, blobs) do
      receive do
        {:edge_push, %{"t" => "blob_get", "ref" => ref, "sha256" => sha}} ->
          f =
            case blobs[sha] do
              nil -> %{"ref" => ref, "sha256" => sha, "error" => "enoent"}
              b -> %{"ref" => ref, "sha256" => sha, "data" => Base.encode64(b)}
            end

          Polianka.EdgeLink.Core.blob_reply(name, f, core)
          serve(core, name, blobs)

        _ ->
          serve(core, name, blobs)
      end
    end

    test "a reported, not uploaded blob is fetched from its edge and cached", %{core: core, store: s} do
      bytes = "figure-bytes"
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      pid = edge(core, "ws1", %{sha => bytes})
      ^sha = report(core, "ws1", 1, bytes)
      refute Blobs.exists?(sha, store: s)
      c = get("/blob/" <> sha)
      assert c.status == 200 and c.resp_body == bytes
      assert Blobs.exists?(sha, store: s)
      # cached: served with the edge gone
      Process.exit(pid, :kill)
      assert get("/blob/" <> sha).status == 200
    end

    test "a post attachment (`blob: sha256:…`) records its edge, so the figure is fetched", %{core: core, store: s} do
      png = <<137, 80, 78, 71, 13, 10, 26, 10, "attached">>
      sha = :crypto.hash(:sha256, png) |> Base.encode16(case: :lower)
      edge(core, "ws3", %{sha => png})
      edge(core, "ws4", %{})

      ev = %{
        "id" => "p_ws3_1",
        "type" => "post",
        "ts" => "2024-11-20T00:00:00Z",
        "payload" => %{
          "attachments" => [
            %{"blob" => "sha256:" <> sha, "bytes" => byte_size(png), "kind" => "image", "mime" => "image/png"}
          ]
        }
      }

      {:ok, 1, []} =
        Polianka.EdgeLink.Core.events("ws3", [%{"seq" => 1, "sid" => "s_ws3", "topic" => "tp_b", "ev" => ev}], core)

      assert Polianka.EdgeLink.Core.blob_source(sha, core) == "ws3"
      c = get("/blob/#{sha}/d/thumb480")
      assert c.status in [200, 302]
      assert get("/blob/" <> sha).resp_body == png
      assert Blobs.exists?(sha, store: s)
    end

    test "an existing figure with no recorded source is found on a connected edge", %{core: core, store: s} do
      png = <<137, 80, 78, 71, 13, 10, 26, 10, "old card">>
      sha = :crypto.hash(:sha256, png) |> Base.encode16(case: :lower)
      edge(core, "ws5", %{})
      edge(core, "ws6", %{sha => png})
      assert Polianka.EdgeLink.Core.blob_source(sha, core) == nil
      c = get("/blob/#{sha}/d/view1600")
      assert c.status in [200, 302]
      c = get("/blob/" <> sha)
      assert c.status == 200 and c.resp_body == png
      assert Blobs.exists?(sha, store: s)
      assert get("/blob/" <> String.duplicate("1", 64)).status == 404
    end

    test "edge offline: fast 404", %{core: core} do
      pid = edge(core, "ws2", %{})
      sha = report(core, "ws2", 1, "never uploaded")
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      Process.sleep(50)
      {us, c} = :timer.tc(fn -> get("/blob/" <> sha) end)
      assert c.status == 404
      assert us < 1_000_000
    end
  end

  test "text derivative: markdown renders as a page, text in a pre, binary 404", %{store: s} do
    {:ok, md} = Blobs.put("# Title\n\n<script>x</script> **bold**\n", store: s, mime: "text/markdown")
    {:ok, log} = Blobs.put("line <1>\nline 2\n", store: s, mime: "text/plain")
    {:ok, bin} = Blobs.put(<<0, 1, 2, 255>>, store: s)

    c = get("/blob/#{md}/d/text?name=notes.md")
    assert c.status == 200 and c.resp_body =~ "<h1" and c.resp_body =~ "<strong>bold</strong>"
    refute c.resp_body =~ "<script>"
    assert ["text/html" <> _] = Plug.Conn.get_resp_header(c, "content-type")
    assert [_] = Plug.Conn.get_resp_header(c, "content-security-policy")

    c = get("/blob/#{log}/d/text?name=run.log")
    assert c.status == 200 and c.resp_body =~ "<pre>line &lt;1&gt;"
    assert get("/blob/#{bin}/d/text").status == 404
    assert get("/blob/#{log}/d/text", %{}).status == 302
  end

  test "a table blob over the size cap is refused from its index row", %{store: s} do
    {:ok, small} = Blobs.put("a,b\n1,2\n", store: s, mime: "text/csv")
    assert {:ok, %{columns: [_, _]}} = PoliankaWeb.TableController.load(small)
    {:ok, big} = Blobs.put("a\n" <> String.duplicate("1\n", 17_000_000), store: s, mime: "text/csv")
    assert :error = PoliankaWeb.TableController.load(big)
    # the cap is decided by the index row alone: even with the blob file gone it answers without a read
    {:ok, dir} = Blobs.blobs_dir(store: s)
    File.rm!(Blobs.path(dir, big))
    assert :error = PoliankaWeb.TableController.load(big)
  end

  test "text derivative of a large blob shows the first 2 MB and says it was cut", %{store: s} do
    big = String.duplicate("héllo wörld\n", 300_000)
    assert byte_size(big) > 2_000_000
    {:ok, sha} = Blobs.put(big, store: s, mime: "text/plain")
    c = get("/blob/#{sha}/d/text?name=big.log")
    assert c.status == 200 and c.resp_body =~ "cut at 2 MB"
    assert byte_size(c.resp_body) < 2_300_000 and String.valid?(c.resp_body)
  end

  test "a blob kept only in a topic node's store opens in folds and downloads, then is copied to the hub store",
       %{store: s} do
    tdir = PoliankaWeb.Fixtures.tmp_dir!("pe_topics")
    Polianka.Config.put_test(:machine_topics_dir, tdir)
    on_exit(fn -> File.rm_rf(tdir) end)
    File.mkdir_p!(Path.join(tdir, "t_other"))
    md = "# Notes\n\nthe full text\n"
    {:ok, sha} = Blobs.put(md, dir: Path.join([tdir, "t_node", "blobs"]), store: s)
    refute Blobs.exists?(sha, store: s)

    c = get("/frag/md/" <> sha)
    assert c.status == 200 and c.resp_body =~ "the full text"
    assert Blobs.exists?(sha, store: s)
    assert get("/frag/text/#{sha}?name=notes.md").status == 200
    assert get("/blob/" <> sha).resp_body == md

    c = get("/frag/md/" <> String.duplicate("0", 64))
    assert c.status == 404 and c.resp_body == "not found"
  end

  test "the boot backfill copies every blob only a topic node holds into the hub store, once", %{store: s} do
    tdir = PoliankaWeb.Fixtures.tmp_dir!("pe_topics")
    on_exit(fn -> File.rm_rf(tdir) end)
    node = Path.join([tdir, "t_node", "blobs"])
    {:ok, only} = Blobs.put("only in the node\n", dir: node, store: s)
    {:ok, both} = Blobs.put("in both\n", dir: node, store: s)
    {:ok, ^both} = Blobs.put("in both\n", store: s)
    File.mkdir_p!(Path.join(tdir, "t_empty"))

    assert Polianka.Blobs.NodeCopy.backfill(tdir, s) == %{copied: 1, present: 1, failed: 0}
    assert Blobs.get(only, store: s) == {:ok, "only in the node\n"}
    assert Polianka.Blobs.NodeCopy.backfill(tdir, s) == %{copied: 0, present: 2, failed: 0}
    assert Polianka.Blobs.NodeCopy.backfill(nil, s) == %{copied: 0, present: 0, failed: 0}
  end

  test "an action's log posted by the host is stored as a blob; a missing one stays a plain entry", %{store: s} do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_log")
    on_exit(fn -> File.rm_rf(dir) end)
    log = Path.join(dir, "act_1.log")
    File.write!(log, "line 1\nline 2\n")
    gone = %{"path" => Path.join(dir, "gone.log"), "caption" => "log act_2"}

    %{"attachments" => [a, b]} =
      Polianka.Edge.Runtime.HostDeps.with_blobs(%{
        "takeaway" => "done",
        "attachments" => [%{"path" => log, "caption" => "log act_1"}, gone]
      })

    assert "sha256:" <> sha = a["blob"]
    assert a["caption"] == "log act_1" and a["name"] == "act_1.log"
    assert Blobs.get(sha, store: s) == {:ok, "line 1\nline 2\n"}
    assert b == gone
  end
end
