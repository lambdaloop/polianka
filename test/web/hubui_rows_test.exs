defmodule PoliankaWeb.HubUiRowsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.TopicLive

  @now ~U[2026-01-01 12:00:00Z]

  test "50: stale release chip after 10 minutes behind ext_live, never for a dev checkout or current root" do
    row = %{"online" => 1, "ext_release" => "aaaaaaa1", "root_mode" => "release", "last_hello_at" => "2026-01-01T11:00:00Z"}
    assert %{kind: "stale", tip: "runs aaaaaaa, live is bbbbbbb"} = TopicLive.stale(row, "bbbbbbb2", "2026-01-01T11:30:00Z", @now)
    # live moved 5 min ago: only "behind", no chip yet
    assert TopicLive.stale(row, "bbbbbbb2", "2026-01-01T11:55:00Z", @now) == nil
    assert TopicLive.stale(row, "aaaaaaa1", nil, @now) == nil
    assert TopicLive.stale(%{row | "ext_release" => nil}, "bbbbbbb2", nil, @now) == nil
    assert TopicLive.stale(%{row | "online" => 0}, "bbbbbbb2", nil, @now) == nil
    assert TopicLive.stale(row, nil, nil, @now) == nil
    assert %{kind: "older"} = TopicLive.stale(%{row | "root_mode" => nil}, "bbbbbbb2", nil, @now)

    html = render_component(&TopicLive.head_pills/1, t: row, online: true, stale: TopicLive.stale(row, "bbbbbbb2", nil, @now))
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
    a = Map.new([__changed__: %{}, nid: "n1", node: nil, cursor: "c9", cards: [], older_n: 1000, send_error: nil])
    sock = %Phoenix.LiveView.Socket{assigns: a}
    assert {:noreply, ^sock} = PoliankaWeb.SessionLive.handle_event("load_older", %{}, sock)
    js = File.read!(Path.join(:code.priv_dir(:polianka), "static/app.js"))
    assert js =~ "addedNodes.length" and js =~ "stampQ"
  end
end
