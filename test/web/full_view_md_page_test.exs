defmodule PoliankaWeb.FullViewMdPageTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.FullViewController

  test "the markdown page links a stylesheet that exists" do
    html = FullViewController.md_page("abc123abc123", "# Title\n\nbody")
    [href] = Regex.run(~r/<link rel="stylesheet" href="([^"]+)"/, html, capture: :all_but_first)
    refute href =~ "/assets/app.css"
    assert href =~ "/static/core.css?vsn="
    [path | _] = String.split(String.replace_prefix(href, "/static/", ""), "?")
    assert File.exists?(Path.join(PoliankaWeb.Assets.static_dir(), path))
  end
end
