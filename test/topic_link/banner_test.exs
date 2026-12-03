defmodule Polianka.TopicLink.BannerTest do
  use ExUnit.Case, async: true

  alias Polianka.TopicLink.Banner

  @owned %{"owner" => "topic_node", "home" => "h"}

  test "a live-owned topic never has a banner" do
    assert Banner.text(%{"owner" => "live"}, nil) == nil
    assert Banner.text(%{"owner" => "live"}, %{up: false, since: 1}) == nil
  end

  test "linked and level shows nothing, linked and behind says how far" do
    assert Banner.text(@owned, %{up: true, behind: 0}) == nil
    assert Banner.text(@owned, %{up: true, behind: nil}) == nil
    assert Banner.text(@owned, %{up: true, behind: 7}) == "replica 7 events behind"
  end

  test "no link says offline, with the time when known" do
    assert Banner.text(@owned, %{up: false, since: 0}) == "offline since 1970-01-01T00:00:00.000Z"
    assert Banner.text(@owned, nil) == "offline"
    assert Banner.text(@owned, %{up: false, since: nil}) == "offline"
  end
end
