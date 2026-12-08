defmodule PoliankaWeb.PwaTest do
  # parity rows 120, 121, 124, 125, 126, H25 (lane hub-session B). Browser behaviour is checked headless
  # (scripts/click_check.sh); here: routes, substitution, layout wiring and the scripts' contracts.
  use ExUnit.Case, async: true
  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2]

  defp static(name), do: File.read!(Path.join(PoliankaWeb.Assets.static_dir(), name))

  test "row 124: manifest is served and points at real icons" do
    conn = PoliankaWeb.PwaController.manifest(build_conn(:get, "/manifest.webmanifest"), %{})
    assert conn.status == 200
    assert hd(get_resp_header(conn, "content-type")) =~ "application/manifest+json"
    m = JSON.decode!(conn.resp_body)
    assert m["display"] == "standalone" and m["start_url"] == "/"

    for %{"src" => "/static/" <> f} <- m["icons"],
        do: assert(File.exists?(Path.join(PoliankaWeb.Assets.static_dir(), f)))
  end

  test "row 125: /sw.js has its version and app shell filled in, /offline is public" do
    conn = PoliankaWeb.PwaController.sw(build_conn(:get, "/sw.js"), %{})
    assert conn.status == 200
    assert get_resp_header(conn, "service-worker-allowed") == ["/"]
    body = conn.resp_body
    refute body =~ "__VERSION__" or body =~ "__SHELL__"
    assert body =~ PoliankaWeb.PwaController.version()
    assert body =~ PoliankaWeb.Assets.url("app.js")
    assert body =~ "searchParams.has('vsn')"
    assert PoliankaWeb.PwaController.offline(build_conn(:get, "/offline"), %{}).resp_body =~ "You're offline"
    # routed outside the login pipeline
    for p <- ["/sw.js", "/manifest.webmanifest", "/offline"] do
      info = Phoenix.Router.route_info(PoliankaWeb.Router, "GET", p, "localhost")
      assert info.plug == PoliankaWeb.PwaController
      refute :login_required in info.pipe_through
    end
  end

  test "/sw.js is routed outside the CSRF-protected browser pipeline (a service worker fetch is a cross-origin-style script GET)" do
    info = Phoenix.Router.route_info(PoliankaWeb.Router, "GET", "/sw.js", "localhost")
    assert :service_worker in info.pipe_through
    refute :browser in info.pipe_through
  end

  test "row 124/125: layout links the manifest, apple meta and the scripts" do
    html = Phoenix.LiveViewTest.rendered_to_string(PoliankaWeb.Layouts.root(%{inner_content: "", page_title: "x"}))
    assert html =~ ~s(rel="manifest") and html =~ "apple-touch-icon" and html =~ "apple-mobile-web-app-capable"
    assert html =~ "keys.js" and html =~ "pwa.js"
  end

  test "row 126: pwa.js badges title and favicon from the needs-you count" do
    js = static("pwa.js")
    assert js =~ "#side-active .cn" and js =~ "document.title" and js =~ "toDataURL"
    assert js =~ "serviceWorker.register('/sw.js'"
  end

  test "rows 120/121/H25: keys.js covers tree nav, M/R/?, aria-expanded" do
    js = static("keys.js")

    for s <- [
          "[role=treeitem]",
          "#sess-tab-report",
          ".composer textarea",
          "kb-help",
          "aria-expanded",
          "[data-load-older]"
        ],
        do: assert(js =~ s, s)
  end
end
