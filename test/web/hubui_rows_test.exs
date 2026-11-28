defmodule PoliankaWeb.HubUiRowsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.TopicLive

  test "50: head pills show the relaunch chip only when a stale state is passed" do
    row = %{"online" => 1, "root_mode" => "release"}
    stale = %{kind: "stale", tip: "root left long ago"}
    html = render_component(&TopicLive.head_pills/1, t: row, online: true, stale: stale)
    assert html =~ ~s(id="stale-pill") and html =~ "older release" and html =~ ~s(id="relaunch-now")
    refute render_component(&TopicLive.head_pills/1, t: row, online: true) =~ "stale-pill"
  end

  test "rob5: fill_shape restores assigns missing after a hot reload" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil}}
    a = PoliankaWeb.SessionLive.fill_shape(sock).assigns
    assert a.card_lo == :unloaded and a.cache_us == %{} and a.job_sheet == nil and a.card_pop == nil
    assert a.nid == "n1"
    assert {:cont, _} = PoliankaWeb.SessionLive.shape_info(:x, sock)
  end

  test "rob14: load_older stops at the DOM bound; stamp observer is frame-throttled" do
    a = Map.new(__changed__: %{}, nid: "n1", node: nil, cursor: "c9", cards: [], older_n: 1000, send_error: nil)
    sock = %Phoenix.LiveView.Socket{assigns: a}
    assert {:noreply, ^sock} = PoliankaWeb.SessionLive.handle_event("load_older", %{}, sock)
    js = File.read!(Path.join(:code.priv_dir(:polianka), "static/app.js"))
    assert js =~ "addedNodes.length" and js =~ "stampQ"
  end

  test "no hover time: localtime, chat stamps, home age and report commit rows set no time title" do
    lt = File.read!(Path.join(:code.priv_dir(:polianka), "static/localtime.js"))
    refute lt =~ "el.title = full"
    js = File.read!(Path.join(:code.priv_dir(:polianka), "static/app.js"))
    refute js =~ "toLocaleString"
    refute js =~ ".title ="
    refute File.read!("lib/polianka_web/live/home_live.ex") =~ ~s(class="ht-age" title=)
    refute File.read!("lib/polianka_web/live/report_live/components.ex") =~ ~s(<span class="cm-l" title=)
  end
end
