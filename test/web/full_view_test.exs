defmodule PoliankaWeb.FullViewTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Fixtures
  alias Polianka.Blobs
  require Phoenix.LiveViewTest

  defp get(path, session \\ %{"user" => "lili"}) do
    Plug.Test.conn(:get, path) |> Plug.Test.init_test_session(session) |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))
  end

  setup do
    Fixtures.start_core()
    ids = Fixtures.seed_topic(transcript: 0)
    long = String.duplicate("x", 500_000) <> "TAIL"
    ents = [
      {"transcript_entry", "#{ids.child}/c1", ids.child,
       %{"node" => ids.child, "entry_id" => "c1", "ord" => 1, "kind" => "tool_call", "role" => "assistant",
         "body" => %{"text" => "", "tool" => %{"call_id" => "k", "name" => "bash", "args" => %{"command" => "echo <hi>"}}}}},
      {"transcript_entry", "#{ids.child}/r1", ids.child,
       %{"node" => ids.child, "entry_id" => "r1", "ord" => 2, "kind" => "tool_result", "role" => "tool",
         "body" => %{"text" => long, "tool" => %{"call_id" => "k", "name" => "bash"}}}}
    ]
    Polianka.EventStore.entity_put_many(Fixtures.store(), ents, 5_000)
    {:ok, ids}
  end

  test "row 29: tool call full view shows uncapped output, escaped args; 404 otherwise; needs login", c do
    r = get("/frag/toolcall/#{c.child}/c1")
    assert r.status == 200
    assert r.resp_body =~ "TAIL" and r.resp_body =~ "echo &lt;hi&gt;"
    assert get("/frag/toolcall/#{c.child}/r1").status == 404
    assert get("/frag/toolcall/#{c.child}/nope").status == 404
    assert get("/frag/toolcall/#{c.child}/c1", %{}).status == 302
  end

  test "row 31: /md/:sha renders a markdown blob with a toc" do
    Application.put_env(:polianka, :test_blob_store, Fixtures.store())
    on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
    {:ok, sha} = Blobs.put("# Title\n\nhello **world**\n\n## Part A\n\n```\n# not a heading\n```\n", store: Fixtures.store(), mime: "text/markdown")
    r = get("/md/" <> sha)
    assert r.status == 200
    assert r.resp_body =~ "<title>Title</title>" and r.resp_body =~ ~s(href="#part-a") and r.resp_body =~ ~s(id="part-a")
    assert r.resp_body =~ "<strong>world</strong>"
    refute r.resp_body =~ "#not-a-heading"
    assert get("/md/" <> String.duplicate("0", 64)).status == 404
    assert get("/md/zz").status == 404
  end

  test "/frag/md/:sha renders the markdown alone for a card's .md fold" do
    Application.put_env(:polianka, :test_blob_store, Fixtures.store())
    on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
    {:ok, sha} = Blobs.put("# Notes\n\nhello **world**\n", store: Fixtures.store(), mime: "text/markdown")
    r = get("/frag/md/" <> sha)
    assert r.status == 200 and r.resp_body =~ "<strong>world</strong>"
    refute r.resp_body =~ "<html"
    assert get("/frag/md/zz").status == 404
  end

  test "a markdown attachment renders as a collapsed fold titled by its heading" do
    sha = String.duplicate("b", 64)
    a = %{"blob" => "sha256:" <> sha, "kind" => "markdown", "name" => "notes.md",
          "meta" => %{"title" => "Why the scorer drifts", "words" => 420, "preview" => "First the loss…"}}
    html = Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: a, key: "r1")
    assert html =~ ~s(<details class="mdx")
    refute html =~ ~s(<details class="mdx" open)
    assert html =~ "Why the scorer drifts" and html =~ "420 words" and html =~ ~s(data-src="/frag/md/#{sha}")
    assert html =~ ~s(id="mdx-r1-bbbbbbbbbbbb") and html =~ ~s(href="/md/#{sha}")
    # a .md file posted without kind markdown folds too; other text files fold through /frag/text, binaries stay links
    assert Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: %{"blob" => sha, "name" => "plan.md"}) =~ "mdx-title\">plan<"
    assert Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: %{"blob" => sha, "name" => "run.log"}) =~ "/frag/text/#{sha}?name=run.log"
    refute Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: %{"blob" => sha, "name" => "m.npz"}) =~ "mdx"
  end

  test "row 98: action ask splits allow-once buttons from an Always allow row of standing grants" do
    a = %{"id" => "a1", "status" => "open", "irreversible_class" => "action", "takeaway" => "deploy?", "node" => "s1",
          "gate" => %{"allows" => "action deploy"}, "grant_ref" => "g9",
          "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "reject", "label" => "Reject"},
                        %{"id" => "grant_session", "label" => "This session"}, %{"id" => "grant_topic", "label" => "This topic · always"}]}
    html = Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.ask_card/1, a: a)
    [main, always] = String.split(html, "data-ask-always", parts: 2)
    assert main =~ "Approve" and not (main =~ "This session")
    assert always =~ ~s(phx-value-answer="grant_session") and always =~ "This topic · always" and always =~ "action deploy"
    assert html =~ "grant g9 did not cover this."
  end

  @tag :tmp_dir
  test "H56: only to_topic: true relays a post to the topic (a topic id string does not)", %{tmp_dir: dir} do
    {:ok, store} = Polianka.EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => "tp_h56", "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => "tp_h56", "name" => "h", "root_session" => "s_root", "host" => "h", "settings" => %{}}}}
    {:ok, h} = Polianka.Core.ToolHandler.start_link(name: nil, store: store, topic: "tp_h56", projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    call = fn n, args -> Polianka.Core.ToolHandler.handle(%{"t" => "tool_req", "req_id" => "01JD5Z8K7Q" <> String.pad_leading("#{n}", 16, "0"), "tool" => "hub_post", "args" => args, "session_id" => "s_root", "cwd" => "/w"}, server: h) end
    assert call.(1, %{"takeaway" => "a", "to_topic" => "tp_other"})["ok"]
    assert call.(2, %{"takeaway" => "b", "to_topic" => true})["ok"]
    {:ok, evs} = Polianka.EventStore.Reader.read(store, "tp_h56", 0, 100)
    posts = for %{"type" => "post.created", "payload" => p} <- evs, do: p["post"] || p
    assert [a, b] = posts
    refute Map.has_key?(a, "to_topic")
    assert b["to_topic"] == true
  end

  describe "text attachments (logs, CSV, JSON, HTML) render inline in a fold" do
    setup do
      Application.put_env(:polianka, :test_blob_store, Fixtures.store())
      on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
      :ok
    end

    test "/frag/text/:sha renders by kind: log monospace, CSV a table, JSON pretty, HTML sandboxed" do
      {:ok, log} = Blobs.put("step 1 <ok>\nstep 2 done\n", store: Fixtures.store(), mime: "text/plain")
      r = get("/frag/text/#{log}?name=stdout.txt")
      assert r.status == 200 and r.resp_body =~ ~s(<pre class="txt-pre">) and r.resp_body =~ "step 1 &lt;ok&gt;"
      {:ok, csv} = Blobs.put("k,score\n5,\"0.4,1\"\n6,0.38\n", store: Fixtures.store(), mime: "text/csv")
      r = get("/frag/text/#{csv}?name=scores.csv")
      assert r.resp_body =~ "<th>score</th>" and r.resp_body =~ "<td>0.4,1</td>" and r.resp_body =~ "<td>0.38</td>"
      {:ok, js} = Blobs.put(~s({"a":1,"b":[2]}), store: Fixtures.store(), mime: "application/json")
      assert get("/frag/text/#{js}?name=m.json").resp_body =~ "&quot;a&quot;: 1"
      {:ok, h} = Blobs.put("<script>alert(1)</script><p>hi</p>", store: Fixtures.store(), mime: "text/html")
      r = get("/frag/text/#{h}?name=page.html")
      assert r.resp_body =~ ~s(<iframe class="txt-html" sandbox="") and not (r.resp_body =~ "<script>")
      {:ok, md} = Blobs.put("# T\n\n**b**", store: Fixtures.store(), mime: "text/markdown")
      assert get("/frag/text/#{md}?name=n.md").resp_body =~ "<strong>b</strong>"
      {:ok, bin} = Blobs.put(<<0, 1, 2, 255, 0>>, store: Fixtures.store(), mime: "application/octet-stream")
      assert get("/frag/text/#{bin}?name=x.log").status == 415
      assert get("/frag/text/zz").status == 404
      assert get("/frag/text/#{String.duplicate("0", 64)}?name=a.log").status == 404
    end

    test "a .log attachment is a fold loading /frag/text; a short solo one opens inline as the card body" do
      sha = String.duplicate("c", 64)
      a = %{"blob" => "sha256:" <> sha, "name" => "stdout.txt", "caption" => "check output", "bytes" => 1200, "mime" => "text/plain"}
      html = Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: a, key: "p1")
      assert html =~ ~s(<details class="mdx") and html =~ ~s(data-src="/frag/text/#{sha}?name=stdout.txt")
      assert html =~ "check output" and html =~ "1 KB"
      refute html =~ ~s(class="f-doc")
      refute html =~ " open"
      html = Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: a, key: "p1", solo: true)
      assert html =~ ~s(<details class="mdx inl") and html =~ " open"
      long = Map.put(a, "bytes", 90_000)
      refute Phoenix.LiveViewTest.render_component(&PoliankaWeb.ReportLive.Components.doc/1, a: long, key: "p1", solo: true) =~ " open"
      assert PoliankaWeb.ReportLive.Components.solo_doc?(%{docs: [a], figures: [], tables: []})
      refute PoliankaWeb.ReportLive.Components.solo_doc?(%{docs: [a], figures: [%{}], tables: []})
    end
  end
end
