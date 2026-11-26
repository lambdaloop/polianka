defmodule PoliankaWeb.AssetsTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Assets

  test "url carries the content hash of the file" do
    bin = File.read!(Path.join(Assets.static_dir(), "core.css"))
    h = :crypto.hash(:md5, bin) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    assert Assets.url("core.css") == "/static/core.css?vsn=#{h}"
    assert Assets.url("no-such-file.css") == "/static/no-such-file.css?vsn=0"
  end

  test "changed forgets a stale hash and returns the new urls" do
    :persistent_term.put({Assets, "core.css"}, "stale000")
    assert Assets.url("core.css") =~ "vsn=stale000"
    assert [%{"name" => "core.css", "url" => url}] = Assets.changed(["core.css"])
    refute url =~ "stale000"
    assert Assets.url("core.css") == url
  end

  test "changed(:all) covers every file under priv/static" do
    names = Enum.map(Assets.changed(:all), & &1["name"])
    assert "core.css" in names and "assets_reload.js" in names
  end

  test "the page hook turns a broadcast into a push_event and ignores other messages" do
    s = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
    files = [%{"name" => "pop.css", "url" => "/static/pop.css?vsn=abc"}]
    assert {:halt, s2} = Assets.handle({:assets_changed, files}, s)
    assert [["assets_changed", %{files: ^files}]] = s2.private.live_temp[:push_events]
    assert {:cont, ^s} = Assets.handle(:something_else, s)
  end

  test "every stylesheet and script of the root layout exists in priv/static" do
    html =
      Phoenix.LiveViewTest.rendered_to_string(
        PoliankaWeb.Layouts.root(%{inner_content: "", page_title: "t", __changed__: nil})
      )

    for [_, name] <- Regex.scan(~r{/static/([\w.]+)\?vsn=([0-9a-f]+)}, html) |> Enum.map(fn [a, b, _] -> [a, b] end) do
      assert File.regular?(Path.join(Assets.static_dir(), name)), "#{name} missing"
    end

    assert html =~ "assets_reload.js?vsn="
    refute html =~ "vsn=0\""
  end
end
